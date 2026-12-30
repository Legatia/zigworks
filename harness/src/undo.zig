//! Undo: a run's changes taken back, file by file, from its snapshots
//! (`snapshots.Store.undo` does the work). Here: the Undo button's data,
//! `u<run>-<token>`, whose token is an HMAC of the run's number with the
//! log's key, so a press is checked with no state kept for it; the line a
//! run's message ends with; and what an undo says.
const std = @import("std");
const snapshots = @import("snapshots.zig");
const HmacSha256 = std.crypto.auth.hmac.sha2.HmacSha256;

/// The button's label.
pub const label = "Undo";

/// The first 16 hex digits of the HMAC-SHA256 of the run's number (in
/// decimal) with `key`.
pub fn token(key: *const [32]u8, rid: u64) [16]u8 {
    var num: [20]u8 = undefined;
    const text = std.fmt.bufPrint(&num, "{d}", .{rid}) catch unreachable;
    var d: [HmacSha256.mac_length]u8 = undefined;
    HmacSha256.create(&d, text, key);
    return std.fmt.bytesToHex(d[0..8].*, .lower);
}

/// Run `rid`'s Undo button data: `u<run>-<token>`.
pub fn data(buf: *[48]u8, key: *const [32]u8, rid: u64) []const u8 {
    const tk = token(key, rid);
    return std.fmt.bufPrint(buf, "u{d}-{s}", .{ rid, &tk }) catch unreachable;
}

/// The run an Undo button's data names when its token is right; null
/// when it is not (another key, another run, a changed digit) or the data
/// is no Undo's.
pub fn check(key: *const [32]u8, d: []const u8) ?u64 {
    const rid = runOf(d) orelse return null;
    const got = d[std.mem.indexOfScalar(u8, d, '-').? + 1 ..];
    if (got.len != 16) return null;
    const want = token(key, rid);
    var diff: u8 = 0;
    for (want, got) |x, y| diff |= x ^ y;
    return if (diff == 0) rid else null;
}

/// The run an Undo button's data names, its token unchecked (the
/// terminal prints `/undo RUN` for it); null for other data.
pub fn runOf(d: []const u8) ?u64 {
    if (d.len < 3 or d[0] != 'u') return null;
    const dash = std.mem.indexOfScalar(u8, d, '-') orelse return null;
    if (dash < 2) return null;
    for (d[1..dash]) |ch| if (!std.ascii.isDigit(ch)) return null;
    const rid = std.fmt.parseInt(u64, d[1..dash], 10) catch return null;
    return if (rid == 0) null else rid;
}

/// "Changed 3 files in notes/ and site/.": what a run changed, in the
/// folders as the store names them (`/` is the workspace), written in
/// `buf`; when that is too short, the number of folders instead.
pub fn line(buf: []u8, files: usize, folders: []const []const u8) []const u8 {
    var w: std.Io.Writer = .fixed(buf);
    whole(&w, files, folders) catch
        return std.fmt.bufPrint(buf, "Changed {d} file{s} in {d} folders.", .{ files, plural(files), folders.len }) catch "";
    return w.buffered();
}

fn whole(w: *std.Io.Writer, files: usize, folders: []const []const u8) !void {
    try w.print("Changed {d} file{s} in ", .{ files, plural(files) });
    for (folders, 0..) |f, i| {
        if (i > 0) try w.writeAll(if (i + 1 == folders.len) " and " else ", ");
        if (std.mem.eql(u8, f, "/")) try w.writeAll("the workspace") else try w.print("{s}/", .{f});
    }
    try w.writeAll(".");
}

fn plural(n: usize) []const u8 {
    return if (n == 1) "" else "s";
}

/// What an undo of run `rid` says. `pressed`: from its Undo button, so
/// the run certainly changed files, and a run with no snapshot kept is
/// too old.
pub fn outcome(a: std.mem.Allocator, rid: u64, res: snapshots.Undone, pressed: bool) ![]const u8 {
    return outcomeFor(a, rid, res, pressed, false);
}

/// `outcome`, for a conversation others read too when `shared`: counts and
/// folders, as the run's "Changed N files in notes/." line said, never the
/// owner's file names.
pub fn outcomeFor(a: std.mem.Allocator, rid: u64, res: snapshots.Undone, pressed: bool, shared: bool) ![]const u8 {
    if (res.partly and res.already == 0 and res.cut.len == 0 and did(res) == .nothing)
        return std.fmt.allocPrint(a, "The rest of run {d} is too old to undo: its snapshots were pruned.", .{rid});
    if (!res.found) {
        if (pressed) return "Too old to undo: its snapshots were pruned.";
        return std.fmt.allocPrint(a, "Nothing kept for run {d}: too old to undo, or it changed no folder that keeps snapshots.", .{rid});
    }
    if (res.folders.len == 0 and res.cut.len > 0 and res.pruned.len == 0) if (try oneWhy(a, res.cut)) |why| {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "Can't be undone: {s}.", .{why});
        try ways(&out, a, res.cut);
        return out.items;
    };
    if (res.folders.len == 0 and res.pruned.len > 0 and res.cut.len == 0) return "Too old to undo: its snapshots were pruned.";
    var put_back: std.ArrayList([]const u8) = .empty;
    var removed: std.ArrayList([]const u8) = .empty;
    var left: std.ArrayList([]const u8) = .empty;
    var failed: std.ArrayList(snapshots.Failed) = .empty;
    var restores: std.ArrayList([]const u8) = .empty;
    var touched: std.ArrayList([]const u8) = .empty;
    var kept: std.ArrayList(snapshots.Stays) = .empty;
    var n_failed: usize = 0;
    var out: std.ArrayList(u8) = .empty;
    for (res.folders) |uf| {
        for (uf.undone) |p| {
            const gone = for (uf.removed) |r| {
                if (std.mem.eql(u8, r, p)) break true;
            } else false;
            try (if (gone) &removed else &put_back).append(a, p);
        }
        try left.appendSlice(a, uf.left);
        try kept.appendSlice(a, uf.kept);
        n_failed += uf.failed.len;
        if (uf.undone.len > 0) try touched.append(a, uf.name);
        try failed.appendSlice(a, uf.failed);
        if (uf.snapshot > 0) try restores.append(a, try std.fmt.allocPrint(a, "/restore {s} {d}", .{ uf.name, uf.snapshot }));
    }
    if (put_back.items.len + removed.items.len > 0) {
        try out.print(a, "Undid run {d}: ", .{rid});
        if (shared) {
            const np = put_back.items.len;
            const nr = removed.items.len;
            if (np > 0) try out.print(a, "put back {d} file{s}", .{ np, plural(np) });
            if (nr > 0) {
                if (np > 0) try out.print(a, " and removed {d}", .{nr}) else try out.print(a, "removed {d} file{s}", .{ nr, plural(nr) });
            }
            try out.appendSlice(a, " in ");
            try folderNames(&out, a, touched.items);
        } else if (put_back.items.len > 0) {
            try out.appendSlice(a, "put back ");
            try names(&out, a, put_back.items);
        }
        if (!shared and removed.items.len > 0) {
            try out.appendSlice(a, if (put_back.items.len > 0) "; removed " else "removed ");
            try names(&out, a, removed.items);
        }
        try out.append(a, '.');
    } else if (whollyDone(res)) {
        if (res.already > 0) return std.fmt.allocPrint(a, already_text, .{rid});
        if (res.same.len > 0) {
            try out.print(a, "Not known what run {d} changed: no snapshot was taken after it. ", .{rid});
            for (res.same) |x| try restores.append(a, try std.fmt.allocPrint(a, "/restore {s} {d}", .{ x.name, x.before }));
            try names(&out, a, restores.items);
            try out.print(a, "{s} {s}", .{ if (res.same.len == 1) " puts the whole folder back." else " put the whole folders back.", way_back_takes });
            return out.items;
        }
        return std.fmt.allocPrint(a, "Run {d} changed no files in folders that keep snapshots.", .{rid});
    } else try out.print(a, "Nothing{s} of run {d} was undone{s}.", .{ if (res.partly) " more" else "", rid, if (res.once) " now; an undo of it before was taken back" else "" });
    if (left.items.len > 0 and shared) {
        const n = left.items.len;
        try out.print(a, "\n{d} file{s} changed since; left as {s}.", .{ n, plural(n), if (n == 1) "it is" else "they are" });
    } else if (left.items.len > 0) {
        try out.append(a, '\n');
        try names(&out, a, left.items);
        try out.appendSlice(a, if (left.items.len == 1) " changed since; left as it is." else " changed since; left as they are.");
    }
    try theirsSaid(&out, a, res.folders, shared);
    // the ways back that take the whole folder
    var n_ways: usize = 0;
    for (res.folders) |uf| if (try linksSaid(&out, a, uf, shared)) {
        n_ways += 1;
    };
    if (kept.items.len > 0 and shared) {
        var n: usize = 0;
        for (kept.items) |k| n += k.files;
        try out.print(a, "\n{d} file{s} {s} left out of snapshots now; left as {s}.", .{ n, plural(n), if (n == 1) "is" else "are", if (n == 1) "it is" else "they are" });
    } else if (kept.items.len > 0) {
        try out.append(a, '\n');
        try asItIs(&out, a, kept.items);
    }
    if (n_failed > 0 and shared) {
        var n_remove: usize = 0;
        for (failed.items) |fl| n_remove += @intFromBool(fl.remove);
        if (n_failed > n_remove) try out.print(a, "\n{d} file{s} not put back.", .{ n_failed - n_remove, plural(n_failed - n_remove) });
        if (n_remove > 0) try out.print(a, "\n{d} file{s} not removed.", .{ n_remove, plural(n_remove) });
    } else if (failed.items.len > 0) {
        try out.append(a, '\n');
        try notDone(&out, a, failed.items, "\n");
    }
    for (res.folders) |uf| if (uf.refused) |why| try out.print(a, "\n{s}: not undone, {s}.", .{ shown(uf.name), why });
    for (res.pruned) |p| try out.print(a, "\n{s}: too old to undo, its snapshots were pruned.", .{shown(p)});
    for (res.cut) |x| {
        try out.print(a, "\n{s}: can't be undone, {s}.", .{ shown(x.name), try cutWhy(a, x.why) });
        const at = x.way orelse continue;
        try out.append(a, ' ');
        try wayBack(&out, a, x.name, x.before, at);
        n_ways += 1;
    }
    if (n_ways > 0) try out.print(a, "\n{s}", .{way_back_takes});
    if (restores.items.len > 0) {
        try out.append(a, '\n');
        try names(&out, a, restores.items);
        try out.appendSlice(a, if (restores.items.len == 1) " takes the undo back." else " take the undo back.");
    }
    return out.items;
}

/// "Not put back: a.md (the disk is full)." for the files of `failed` that
/// were to be written, "Not removed: b.md (in use or not allowed)." for
/// those that were to be deleted, `between` them; the first 20 of each.
pub fn notDone(out: *std.ArrayList(u8), a: std.mem.Allocator, failed: []const snapshots.Failed, between: []const u8) !void {
    var said = false;
    for ([_]bool{ false, true }) |remove| {
        var n: usize = 0;
        for (failed) |fl| {
            if (fl.remove != remove) continue;
            n += 1;
            if (n > 20) continue;
            if (n == 1) try out.print(a, "{s}{s}", .{ if (said) between else "", if (remove) "Not removed: " else "Not put back: " });
            try out.print(a, "{s}{s} ({s})", .{ if (n > 1) ", " else "", fl.path, fl.why });
        }
        if (n == 0) continue;
        if (n > 20) try out.print(a, " and {d} more", .{n - 20});
        try out.append(a, '.');
        said = true;
    }
}

/// Whether an undo put anything back: now; or not, as all of it was as
/// before the run already (`before`), some of it was left, failed or was
/// refused and may be undone later (`rest`), or there is nothing more to
/// undo (`nothing`: too old, not known, or no file changed).
pub const Did = enum { now, before, rest, nothing };

pub fn did(res: snapshots.Undone) Did {
    for (res.folders) |uf| if (uf.undone.len > 0) return .now;
    for (res.folders) |uf| if (uf.left.len + uf.links.len + uf.kept.len + uf.failed.len > 0) return .rest;
    if (refusedAny(res)) return .rest;
    // (what was a run's undone before stays so: said, and nothing to try again)
    for (res.folders) |uf| if (uf.theirs.len > 0) return .nothing;
    return if (res.already > 0 and res.pruned.len + res.cut.len == 0) .before else .nothing;
}

/// Nothing of the run was left, failed or refused, and nothing shows that
/// it changed more. Not so where a file was left because it was a run's
/// undone before: that is said, and "undone already" would not be true.
pub fn whollyDone(res: snapshots.Undone) bool {
    for (res.folders) |uf| if (uf.left.len + uf.links.len + uf.kept.len + uf.failed.len + uf.theirs.len > 0) return false;
    return res.pruned.len + res.cut.len == 0 and !refusedAny(res);
}

/// The files that were, without this run's change, what a run undone before
/// had made of them (`snapshots.Theirs`): a line for each such run, for
/// those it had made ("not put back") and for those it had changed ("left").
fn theirsSaid(out: *std.ArrayList(u8), a: std.mem.Allocator, folders: []const snapshots.UndoFolder, shared: bool) !void {
    var runs: std.AutoArrayHashMapUnmanaged(u64, void) = .empty;
    for (folders) |uf| for (uf.theirs) |x| try runs.put(a, x.run, {});
    std.mem.sort(u64, runs.keys(), {}, std.sort.asc(u64));
    for (runs.keys()) |run| for ([_]bool{ true, false }) |made| {
        var list: std.ArrayList([]const u8) = .empty;
        for (folders) |uf| for (uf.theirs) |x| if (x.run == run and x.made == made) try list.append(a, x.path);
        const n = list.items.len;
        if (n == 0) continue;
        try out.append(a, '\n');
        if (shared) try out.print(a, "{d} file{s}", .{ n, plural(n) }) else try names(out, a, list.items);
        if (made) {
            try out.print(a, " {s} made by run {d}, which is undone; not put back.", .{ if (n == 1) "was" else "were", run });
        } else try out.print(a, " {s} as before run {d}, which is undone; left as {s}.", .{ if (n == 1) "is" else "are", run, if (n == 1) "it is" else "they are" });
    };
}

const already_text = "Run {d}'s changes are undone already.";

/// The answer to a plain `/undo` where the conversation's newest run, `rid`,
/// can't be taken back: why, its ways back, and the run before it
/// (`before`; null: none), which nobody meant.
pub fn cannot(a: std.mem.Allocator, rid: u64, cut: []const snapshots.Cut, before: ?u64) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "Run {d} can't be undone", .{rid});
    if (try oneWhy(a, cut)) |why| {
        try out.print(a, ": {s}.", .{why});
    } else {
        try out.append(a, '.');
        for (cut) |x| try out.print(a, "\n{s}: {s}.", .{ shown(x.name), try cutWhy(a, x.why) });
    }
    try ways(&out, a, cut);
    if (before) |n| try out.print(a, "\n/undo {d} takes back the run before it.", .{n});
    return out.items;
}

/// A line for each way back of `cut`, and what they take besides.
fn ways(out: *std.ArrayList(u8), a: std.mem.Allocator, cut: []const snapshots.Cut) !void {
    var n: usize = 0;
    for (cut) |x| if (x.way) |at| {
        try out.append(a, '\n');
        try wayBack(out, a, x.name, x.before, at);
        n += 1;
    };
    if (n > 0) try out.print(a, "{s}{s}", .{ if (n > 1) "\n" else " ", way_back_takes });
}

/// Why a run's changes in a folder are not known.
fn cutWhy(a: std.mem.Allocator, why: snapshots.Cut.Why) ![]const u8 {
    return switch (why) {
        .stopped => "harness stopped before it kept what the run changed",
        .refused => |w| std.fmt.allocPrint(a, "no snapshot was taken after the run ({s})", .{refusal(w)}),
        .no_before => |w| std.fmt.allocPrint(a, "no snapshot was taken before the run ({s})", .{refusal(w)}),
        .unknown => "no snapshot was taken after the run",
    };
}

/// Why a snapshot was refused or failed, as the log has it, in words.
fn refusal(why: []const u8) []const u8 {
    if (std.mem.eql(u8, why, "NoSpaceLeft")) return "the disk is full";
    if (std.mem.eql(u8, why, "LinkOnTheWay")) return "it is a symbolic link";
    if (std.mem.eql(u8, why, "CantBeRead")) return "the folder can't be read";
    return why;
}

/// The reason all of `cut` have; null: not one for all.
fn oneWhy(a: std.mem.Allocator, cut: []const snapshots.Cut) !?[]const u8 {
    const first = try cutWhy(a, cut[0].why);
    for (cut[1..]) |x| if (!std.mem.eql(u8, first, try cutWhy(a, x.why))) return null;
    return first;
}

/// What `/restore` does besides (`Store.restore`): it knows no run.
const way_back_takes = "Everything changed there since goes back too; files made since are deleted.";

/// The way back where a run's own changes aren't known: its "before", with
/// the time it was taken (`at`; "": left out, the line it stands under has one).
fn wayBack(out: *std.ArrayList(u8), a: std.mem.Allocator, name: []const u8, before: u64, at: []const u8) !void {
    try out.print(a, "/restore {s} {d} puts the whole {s} back as it was before the run", .{ name, before, if (std.mem.eql(u8, name, "/")) "workspace" else "folder" });
    if (at.len > 0) try out.print(a, " ({s})", .{at});
    try out.append(a, '.');
}

/// What the desk's chat says of a run harness stopped in, for the folders
/// it may have changed files in.
pub fn maybe(a: std.mem.Allocator, list: []const snapshots.Maybe) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (list, 0..) |x, i| {
        if (i > 0) try out.append(a, '\n');
        try out.appendSlice(a, "It may have changed files in ");
        try folderNames(&out, a, &.{x.name});
        try out.appendSlice(a, if (x.missing) ", which isn't there now." else ".");
        if (!x.way) continue;
        try out.append(a, ' ');
        try wayBack(&out, a, x.name, x.before, "");
        n += 1;
    }
    if (n > 0) try out.print(a, "{s}{s}", .{ if (list.len > 1) "\n" else " ", way_back_takes });
    return out.items;
}

/// The files of folder `uf` the run left links in the place of, and the way
/// back of those a `/restore` writes: not what lay in a folder that is a
/// link now. Whether it named that way.
fn linksSaid(out: *std.ArrayList(u8), a: std.mem.Allocator, uf: snapshots.UndoFolder, shared: bool) !bool {
    var way = false;
    for ([_]bool{ true, false }) |file| {
        var list: std.ArrayList([]const u8) = .empty;
        for (uf.links) |x| if (x.file == file) try list.append(a, x.path);
        const n = list.items.len;
        if (n == 0) continue;
        try out.append(a, '\n');
        if (shared) {
            try out.print(a, "{d} {s}{s} in ", .{ n, if (file) "file" else "folder", plural(n) });
            try folderNames(out, a, &.{uf.name});
        } else try names(out, a, list.items);
        try out.appendSlice(a, if (n == 1) " is a link now; not undone." else " are links now; not undone.");
        if (!file) continue;
        try out.append(a, ' ');
        try wayBack(out, a, uf.name, uf.before, "");
        way = true;
    }
    return way;
}

fn refusedAny(res: snapshots.Undone) bool {
    for (res.folders) |uf| if (uf.refused != null) return true;
    return false;
}

/// A folder as the owner reads it: `notes/`, or the workspace.
fn shown(name: []const u8) []const u8 {
    if (std.mem.eql(u8, name, "/")) return "The workspace";
    return name;
}

/// "a", "a and b", "a, b and c" (the first 20, then how many more).
/// Folders as the changed line names them: `notes/ and the workspace`.
fn folderNames(out: *std.ArrayList(u8), a: std.mem.Allocator, list: []const []const u8) !void {
    for (list, 0..) |f, i| {
        if (i > 0) try out.appendSlice(a, if (i + 1 == list.len) " and " else ", ");
        if (std.mem.eql(u8, f, "/")) try out.appendSlice(a, "the workspace") else try out.print(a, "{s}/", .{f});
    }
}

/// What a restore or an undo left as it is, and why: "Left as it is:
/// notes/cache/ (left out by skip now)."
pub fn asItIs(out: *std.ArrayList(u8), a: std.mem.Allocator, kept: []const snapshots.Stays) !void {
    try out.appendSlice(a, if (kept.len == 1) "Left as it is: " else "Left as they are: ");
    for (kept[0..@min(kept.len, 20)], 0..) |k, i| try out.print(a, "{s}{s} ({s})", .{ if (i > 0) ", " else "", k.path, k.why });
    if (kept.len > 20) try out.print(a, " and {d} more", .{kept.len - 20});
    try out.append(a, '.');
}

fn names(out: *std.ArrayList(u8), a: std.mem.Allocator, list: []const []const u8) !void {
    const n = @min(list.len, 20);
    for (list[0..n], 0..) |x, i| {
        if (i > 0) try out.appendSlice(a, if (i + 1 == n and list.len <= 20) " and " else ", ");
        try out.appendSlice(a, x);
    }
    if (list.len > 20) try out.print(a, " and {d} more", .{list.len - 20});
}

/// A message's text with an undo's outcome after it, within `max` bytes:
/// the outcome whole, the text cut (and marked) when both don't fit.
pub fn edited(a: std.mem.Allocator, text: []const u8, said: []const u8, max: usize) ![]const u8 {
    const what = cutUtf8(said, max / 2);
    if (text.len + 2 + what.len <= max) return std.fmt.allocPrint(a, "{s}\n\n{s}", .{ text, what });
    const room = max - what.len - 2 - "…".len;
    return std.fmt.allocPrint(a, "{s}…\n\n{s}", .{ cutUtf8(text, room), what });
}

/// `s` cut to at most `max` bytes, never inside a UTF-8 sequence.
fn cutUtf8(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

// ---- tests ----

const t = std.testing;

test "the_undo_data_carries_the_run_and_its_hmac" {
    const key: [32]u8 = @splat(7);
    const other: [32]u8 = @splat(8);
    var buf: [48]u8 = undefined;
    const d = data(&buf, &key, 41);
    try t.expect(std.mem.startsWith(u8, d, "u41-"));
    try t.expectEqual(4 + 16, d.len);
    for (d[4..]) |ch| try t.expect(std.ascii.isHex(ch) and !std.ascii.isUpper(ch));
    try t.expectEqual(41, check(&key, d).?);
    try t.expectEqual(41, runOf(d).?);
    // another key
    try t.expectEqual(null, check(&other, d));
    // this token on another run
    var moved: [48]u8 = undefined;
    try t.expectEqual(null, check(&key, try std.fmt.bufPrint(&moved, "u42{s}", .{d[3..]})));
    // a changed digit
    var changed: [48]u8 = undefined;
    @memcpy(changed[0..d.len], d);
    changed[d.len - 1] = if (d[d.len - 1] == '0') '1' else '0';
    try t.expectEqual(null, check(&key, changed[0..d.len]));
    // not an Undo's data
    for ([_][]const u8{ "u41", "u-x", "ux-0123456789abcdef", "u41-", "u0-0123456789abcdef", "r1-x:1", "i3-0123456789abcdef:once", "" }) |bad| {
        try t.expectEqual(null, check(&key, bad));
    }
    try t.expectEqual(null, check(&key, d[0 .. d.len - 1]));
    try t.expectEqual(null, runOf("r1-abc:1"));
}

test "the_changed_line_names_the_folders" {
    var buf: [256]u8 = undefined;
    try t.expectEqualStrings("Changed 1 file in notes/.", line(&buf, 1, &.{"notes"}));
    try t.expectEqualStrings("Changed 3 files in notes/ and site/.", line(&buf, 3, &.{ "notes", "site" }));
    try t.expectEqualStrings("Changed 5 files in a/, b/ and work/shop/.", line(&buf, 5, &.{ "a", "b", "work/shop" }));
    try t.expectEqualStrings("Changed 2 files in the workspace.", line(&buf, 2, &.{"/"}));
    var small: [40]u8 = undefined;
    try t.expectEqualStrings("Changed 9 files in 4 folders.", line(&small, 9, &.{ "first-folder", "second-folder", "third", "fourth" }));
}

test "a_shared_conversation_hears_counts_not_file_names" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const x = arena.allocator();
    const all: snapshots.Undone = .{ .found = true, .folders = &.{.{ .name = "notes", .snapshot = 7, .undone = &.{ "notes/a.md", "notes/b.md", "notes/c.md" }, .removed = &.{"notes/c.md"} }} };
    try t.expectEqualStrings("Undid run 41: put back 2 files and removed 1 in notes/.\n/restore notes 7 takes the undo back.", try outcomeFor(x, 41, all, true, true));
    const some: snapshots.Undone = .{ .found = true, .pruned = &.{"site"}, .folders = &.{
        .{ .name = "notes", .snapshot = 7, .undone = &.{"notes/c.md"}, .removed = &.{"notes/c.md"}, .left = &.{ "notes/a.md", "notes/b.md" }, .failed = &.{ .{ .path = "notes/d.md", .why = "in use or not allowed" }, .{ .path = "notes/sub/made", .why = "in use or not allowed", .remove = true } } },
        .{ .name = "/", .snapshot = 3, .undone = &.{"x.txt"} },
    } };
    try t.expectEqualStrings(
        \\Undid run 41: put back 1 file and removed 1 in notes/ and the workspace.
        \\2 files changed since; left as they are.
        \\1 file not put back.
        \\1 file not removed.
        \\site: too old to undo, its snapshots were pruned.
        \\/restore notes 7 and /restore / 3 take the undo back.
    , try outcomeFor(x, 41, some, false, true));
    const out: snapshots.Undone = .{ .found = true, .folders = &.{.{ .name = "notes", .kept = &.{ .{ .path = "notes/cache/", .why = "left out by skip now", .files = 2 }, .{ .path = "notes/big.bin", .why = "over 100 MiB now" } } }} };
    try t.expectEqualStrings("Nothing of run 41 was undone.\n3 files are left out of snapshots now; left as they are.", try outcomeFor(x, 41, out, true, true));
    try t.expectEqualStrings("Undid run 9: removed 1 file in notes/.", try outcomeFor(x, 9, .{ .found = true, .folders = &.{.{ .name = "notes", .undone = &.{"notes/g.md"}, .removed = &.{"notes/g.md"} }} }, true, true));
}

test "a_run_that_can_t_be_undone_is_named_with_the_one_before_it" {
    var arena = std.heap.ArenaAllocator.init(t.allocator);
    defer arena.deinit();
    const x = arena.allocator();
    const one: snapshots.Cut = .{ .name = "notes", .before = 7, .why = .stopped, .way = "14:03" };
    try t.expectEqualStrings(
        \\Run 16 can't be undone: harness stopped before it kept what the run changed.
        \\/restore notes 7 puts the whole folder back as it was before the run (14:03). Everything changed there since goes back too; files made since are deleted.
        \\/undo 14 takes back the run before it.
    , try cannot(x, 16, &.{one}, 14));
    // it may have changed nothing there: no way back, and none before it
    try t.expectEqualStrings("Run 16 can't be undone: harness stopped before it kept what the run changed.", try cannot(x, 16, &.{.{ .name = "notes", .before = 7, .why = .stopped }}, null));
    // more folders, each with its reason
    try t.expectEqualStrings(
        \\Run 16 can't be undone.
        \\notes: harness stopped before it kept what the run changed.
        \\The workspace: no snapshot was taken before the run (the disk is full).
        \\/restore notes 7 puts the whole folder back as it was before the run (14:03). Everything changed there since goes back too; files made since are deleted.
        \\/undo 14 takes back the run before it.
    , try cannot(x, 16, &.{ one, .{ .name = "/", .why = .{ .no_before = "NoSpaceLeft" } } }, 14));
}

test "what_an_undo_says" {
    const a = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const x = arena.allocator();
    const all: snapshots.Undone = .{ .found = true, .folders = &.{.{ .name = "notes", .snapshot = 7, .undone = &.{ "notes/a.md", "notes/b.md", "notes/c.md" }, .removed = &.{"notes/c.md"} }} };
    try t.expectEqualStrings("Undid run 41: put back notes/a.md and notes/b.md; removed notes/c.md.\n/restore notes 7 takes the undo back.", try outcome(x, 41, all, true));
    const some: snapshots.Undone = .{ .found = true, .pruned = &.{"site"}, .folders = &.{
        .{ .name = "notes", .snapshot = 7, .undone = &.{"notes/c.md"}, .removed = &.{"notes/c.md"}, .left = &.{ "notes/a.md", "notes/b.md" }, .failed = &.{ .{ .path = "notes/d.md", .why = "in use or not allowed" }, .{ .path = "notes/sub/made", .why = "in use or not allowed", .remove = true } } },
        .{ .name = "/", .snapshot = 3, .undone = &.{"x.txt"} },
    } };
    try t.expectEqualStrings(
        \\Undid run 41: put back x.txt; removed notes/c.md.
        \\notes/a.md and notes/b.md changed since; left as they are.
        \\Not put back: notes/d.md (in use or not allowed).
        \\Not removed: notes/sub/made (in use or not allowed).
        \\site: too old to undo, its snapshots were pruned.
        \\/restore notes 7 and /restore / 3 take the undo back.
    , try outcome(x, 41, some, false));
    try t.expectEqualStrings("Nothing of run 41 was undone.\nnotes/a.md changed since; left as it is.", try outcome(x, 41, .{ .found = true, .folders = &.{.{ .name = "notes", .left = &.{"notes/a.md"} }} }, true));
    const out: snapshots.Undone = .{ .found = true, .folders = &.{.{ .name = "notes", .snapshot = 7, .undone = &.{"notes/a.md"}, .kept = &.{.{ .path = "notes/cache/", .why = "left out by skip now", .files = 2 }} }} };
    try t.expectEqualStrings("Undid run 41: put back notes/a.md.\nLeft as it is: notes/cache/ (left out by skip now).\n/restore notes 7 takes the undo back.", try outcome(x, 41, out, true));
    try t.expectEqualStrings("Run 41's changes are undone already.", try outcome(x, 41, .{ .found = true, .already = 2, .folders = &.{.{ .name = "notes" }} }, true));
    // a file that was a run's undone before: said, never "undone already"
    const theirs: snapshots.UndoFolder = .{ .name = "notes", .theirs = &.{ .{ .path = "notes/draft.md", .run = 40, .made = true }, .{ .path = "notes/list.md", .run = 40, .made = false }, .{ .path = "notes/plan.md", .run = 39, .made = true }, .{ .path = "notes/todo.md", .run = 39, .made = true } } };
    const theirs_said =
        \\notes/plan.md and notes/todo.md were made by run 39, which is undone; not put back.
        \\notes/draft.md was made by run 40, which is undone; not put back.
        \\notes/list.md is as before run 40, which is undone; left as it is.
    ;
    try t.expectEqualStrings("Nothing of run 41 was undone.\n" ++ theirs_said, try outcome(x, 41, .{ .found = true, .already = 2, .folders = &.{theirs} }, true));
    try t.expectEqual(Did.nothing, did(.{ .found = true, .already = 2, .folders = &.{theirs} }));
    var both = theirs;
    both.undone = &.{"notes/a.md"};
    both.snapshot = 7;
    try t.expectEqualStrings("Undid run 41: put back notes/a.md.\n" ++ theirs_said ++ "\n/restore notes 7 takes the undo back.", try outcome(x, 41, .{ .found = true, .folders = &.{both} }, true));
    try t.expectEqualStrings("Undid run 41: put back 1 file in notes/.\n2 files were made by run 39, which is undone; not put back.\n1 file was made by run 40, which is undone; not put back.\n1 file is as before run 40, which is undone; left as it is.\n/restore notes 7 takes the undo back.", try outcomeFor(x, 41, .{ .found = true, .folders = &.{both} }, true, true));
    try t.expectEqualStrings("Run 41 changed no files in folders that keep snapshots.", try outcome(x, 41, .{ .found = true }, false));
    try t.expectEqualStrings("Too old to undo: its snapshots were pruned.", try outcome(x, 41, .{ .found = true, .pruned = &.{"notes"} }, false));
    try t.expectEqualStrings("Too old to undo: its snapshots were pruned.", try outcome(x, 41, .{}, true));
    var one = [_]snapshots.Cut{.{ .name = "notes", .before = 12, .why = .stopped, .way = "2026-12-22 14:03" }};
    const kept = "Can't be undone: harness stopped before it kept what the run changed.\n/restore notes 12 puts the whole folder back as it was before the run (2026-12-22 14:03). Everything changed there since goes back too; files made since are deleted.";
    for ([_]bool{ true, false }) |by_button| try t.expectEqualStrings(kept, try outcome(x, 41, .{ .found = true, .cut = &one }, by_button));
    // not known whether it changed anything there: no way back
    one[0].way = null;
    try t.expectEqualStrings("Can't be undone: harness stopped before it kept what the run changed.", try outcome(x, 41, .{ .found = true, .cut = &one }, true));
    one[0].why = .{ .refused = "over 20000 files" };
    try t.expectEqualStrings("Can't be undone: no snapshot was taken after the run (over 20000 files).", try outcome(x, 41, .{ .found = true, .cut = &one }, true));
    // an error of the system's by what it is
    one[0].why = .{ .refused = "NoSpaceLeft" };
    try t.expectEqualStrings("Can't be undone: no snapshot was taken after the run (the disk is full).", try outcome(x, 41, .{ .found = true, .cut = &one }, true));
    one[0].why = .{ .refused = "LinkOnTheWay" };
    try t.expectEqualStrings("Can't be undone: no snapshot was taken after the run (it is a symbolic link).", try outcome(x, 41, .{ .found = true, .cut = &one }, true));
    one[0].why = .{ .refused = "over 20000 files" };
    var two = [_]snapshots.Cut{ .{ .name = "/", .before = 3, .why = .stopped, .way = "2026-12-22 14:03" }, .{ .name = "notes", .before = 12, .why = .stopped, .way = "2026-12-22 14:05" } };
    try t.expectEqualStrings(
        \\Can't be undone: harness stopped before it kept what the run changed.
        \\/restore / 3 puts the whole workspace back as it was before the run (2026-12-22 14:03).
        \\/restore notes 12 puts the whole folder back as it was before the run (2026-12-22 14:05).
        \\Everything changed there since goes back too; files made since are deleted.
    , try outcome(x, 41, .{ .found = true, .cut = &two }, true));
    two[1].why = one[0].why;
    two[1].way = null;
    try t.expectEqualStrings(
        \\Nothing of run 41 was undone.
        \\The workspace: can't be undone, harness stopped before it kept what the run changed. /restore / 3 puts the whole workspace back as it was before the run (2026-12-22 14:03).
        \\notes: can't be undone, no snapshot was taken after the run (over 20000 files).
        \\Everything changed there since goes back too; files made since are deleted.
    , try outcome(x, 41, .{ .found = true, .cut = &two }, true));
    one[0].why = .stopped;
    one[0].way = "2026-12-22 14:03";
    try expectStarts(try outcome(x, 41, .{ .found = true, .pruned = &.{"site"}, .cut = &one }, true), "Nothing of run 41 was undone.\nsite: too old to undo, its snapshots were pruned.\nnotes: can't be undone, harness stopped before it kept what the run changed. /restore notes 12 puts");
    try t.expectEqualStrings("Nothing kept for run 41: too old to undo, or it changed no folder that keeps snapshots.", try outcome(x, 41, .{}, false));
    try t.expectEqualStrings("Nothing of run 41 was undone.\nnotes: not undone, it is a symbolic link.", try outcome(x, 41, .{ .found = true, .folders = &.{.{ .name = "notes", .refused = "it is a symbolic link" }} }, true));
}

test "an_undo_did_all_of_it_left_some_of_it_or_has_nothing_more" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const undid: snapshots.UndoFolder = .{ .name = "notes", .undone = &.{"notes/a.md"} };
    const left: snapshots.UndoFolder = .{ .name = "notes", .left = &.{"notes/b.md"} };
    const failed: snapshots.UndoFolder = .{ .name = "notes", .failed = &.{.{ .path = "notes/b.md", .why = "read-only" }} };
    const refused: snapshots.UndoFolder = .{ .name = "work", .refused = "its folder is a symbolic link" };
    const same: snapshots.UndoFolder = .{ .name = "notes" };
    try t.expectEqual(.now, did(.{ .found = true, .already = 1, .folders = &.{ undid, left } }));
    // all of it was as before the run
    try t.expectEqual(.before, did(.{ .found = true, .already = 2, .folders = &.{same} }));
    // some of it stays, whatever of it was as before: it can be undone later
    for ([_]usize{ 0, 1 }) |already| {
        try t.expectEqual(.rest, did(.{ .found = true, .already = already, .folders = &.{left} }));
        try t.expectEqual(.rest, did(.{ .found = true, .already = already, .folders = &.{failed} }));
        try t.expectEqual(.rest, did(.{ .found = true, .already = already, .folders = &.{ same, refused } }));
        try t.expectEqual(.rest, did(.{ .found = true, .already = already, .folders = &.{left}, .pruned = &.{"work"} }));
        // what is left of it is too old: no press can undo more
        try t.expectEqual(.nothing, did(.{ .found = true, .already = already, .folders = &.{same}, .pruned = &.{"work"} }));
        try t.expectEqual(.nothing, did(.{ .found = true, .already = already, .pruned = &.{"work"} }));
    }
    try t.expectEqual(.nothing, did(.{}));
    try t.expectEqualStrings("Nothing more of run 41 was undone.\nnotes/b.md changed since; left as it is.", try outcome(a, 41, .{ .found = true, .already = 1, .partly = true, .folders = &.{left} }, true));
    // as before the run, though by no undo
    for ([_]usize{ 0, 1 }) |already| try t.expectEqualStrings("Nothing of run 41 was undone.\nnotes/b.md changed since; left as it is.", try outcome(a, 41, .{ .found = true, .already = already, .folders = &.{left} }, true));
}

test "a_file_that_is_a_link_now_is_named_with_its_way_back" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const one: snapshots.UndoFolder = .{ .name = "notes", .before = 7, .links = &.{.{ .path = "notes/e", .file = true }} };
    // all of the folder goes back, not the file alone
    const back = "/restore notes 7 puts the whole folder back as it was before the run.\nEverything changed there since goes back too; files made since are deleted.";
    try t.expectEqual(.rest, did(.{ .found = true, .folders = &.{one} }));
    try t.expectEqualStrings("Nothing of run 41 was undone.\nnotes/e is a link now; not undone. " ++ back, try outcome(a, 41, .{ .found = true, .folders = &.{one} }, true));
    try t.expectEqualStrings("Nothing of run 41 was undone.\n1 file in notes/ is a link now; not undone. " ++ back, try outcomeFor(a, 41, .{ .found = true, .folders = &.{one} }, true, true));
    // what lies behind a linked folder no /restore writes
    const more: snapshots.UndoFolder = .{ .name = "/", .before = 3, .snapshot = 9, .undone = &.{"a"}, .links = &.{ .{ .path = "d", .file = false }, .{ .path = "e", .file = true }, .{ .path = "f", .file = true } } };
    try t.expectEqualStrings(
        \\Undid run 41: put back a.
        \\e and f are links now; not undone. /restore / 3 puts the whole workspace back as it was before the run.
        \\d is a link now; not undone.
        \\Everything changed there since goes back too; files made since are deleted.
        \\/restore / 9 takes the undo back.
    , try outcome(a, 41, .{ .found = true, .folders = &.{more} }, true));
}

test "what_a_run_without_an_after_changed_is_not_known" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const notes: snapshots.Cut = .{ .name = "notes", .before = 8 };
    const one: snapshots.Undone = .{ .found = true, .same = &.{notes} };
    try t.expectEqual(.nothing, did(one));
    try t.expectEqualStrings("Not known what run 501 changed: no snapshot was taken after it. /restore notes 8 puts the whole folder back. Everything changed there since goes back too; files made since are deleted.", try outcome(a, 501, one, false));
    const two: snapshots.Undone = .{ .found = true, .same = &.{ .{ .name = "/", .before = 5 }, notes } };
    try t.expectEqualStrings("Not known what run 501 changed: no snapshot was taken after it. /restore / 5 and /restore notes 8 put the whole folders back. Everything changed there since goes back too; files made since are deleted.", try outcome(a, 501, two, false));
    // where the owner put the others back since, nothing of it is there
    try t.expectEqualStrings("Run 501's changes are undone already.", try outcome(a, 501, .{ .found = true, .already = 1 }, false));
}

test "the_rest_of_a_run_is_too_old_once_its_snapshots_are_gone" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const same: snapshots.UndoFolder = .{ .name = "work" };
    const rest = "The rest of run 42 is too old to undo: its snapshots were pruned.";
    for ([_]bool{ true, false }) |pressed| {
        try t.expectEqualStrings(rest, try outcome(a, 42, .{ .found = true, .partly = true, .pruned = &.{"notes"} }, pressed));
        try t.expectEqualStrings(rest, try outcome(a, 42, .{ .partly = true }, pressed));
    }
    // what is still kept tells more
    try expectStarts(try outcome(a, 42, .{ .found = true, .partly = true, .already = 1, .folders = &.{same}, .pruned = &.{"notes"} }, true), "Nothing more of run 42 was undone.\nnotes: too old to undo");
    try expectStarts(try outcome(a, 42, .{ .found = true, .partly = true, .folders = &.{.{ .name = "work", .left = &.{"work/b.md"} }}, .pruned = &.{"notes"} }, true), "Nothing more of run 42 was undone.\nwork/b.md changed since");
    try t.expectEqualStrings("Run 42's changes are undone already.", try outcome(a, 42, .{ .found = true, .partly = true, .already = 1 }, true));
}

fn expectStarts(got: []const u8, want: []const u8) !void {
    try t.expectEqualStrings(want, got[0..@min(got.len, want.len)]);
}

test "what_a_run_that_was_cut_off_may_have_changed" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const x = arena.allocator();
    try t.expectEqualStrings("It may have changed files in notes/.", try maybe(x, &.{.{ .name = "notes", .before = 12, .way = false }}));
    try t.expectEqualStrings("It may have changed files in notes/, which isn't there now.", try maybe(x, &.{.{ .name = "notes", .before = 12, .way = false, .missing = true }}));
    try t.expectEqualStrings("It may have changed files in notes/. /restore notes 12 puts the whole folder back as it was before the run. Everything changed there since goes back too; files made since are deleted.", try maybe(x, &.{.{ .name = "notes", .before = 12, .way = true }}));
    try t.expectEqualStrings(
        \\It may have changed files in the workspace. /restore / 3 puts the whole workspace back as it was before the run.
        \\It may have changed files in site/.
        \\Everything changed there since goes back too; files made since are deleted.
    , try maybe(x, &.{ .{ .name = "/", .before = 3, .way = true }, .{ .name = "site", .before = 4, .way = false } }));
}

test "an_edited_message_keeps_the_outcome_whole" {
    const a = t.allocator;
    var arena: std.heap.ArenaAllocator = .init(a);
    defer arena.deinit();
    const x = arena.allocator();
    try t.expectEqualStrings("Done.\n\nUndid run 4: removed a.", try edited(x, "Done.", "Undid run 4: removed a.", 4096));
    // thirty é, two bytes each
    var long: [60]u8 = undefined;
    for (0..30) |i| @memcpy(long[2 * i ..][0..2], "é");
    const e = try edited(x, &long, "Undid.", 40);
    try t.expect(e.len <= 40);
    try t.expect(std.mem.endsWith(u8, e, "…\n\nUndid."));
    try t.expect(std.unicode.utf8ValidateSlice(e));
}
