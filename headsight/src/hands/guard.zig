//! What `headsight guard` says for what it hears. Pure: the listening is
//! in src/mac/hands.m, the printing in run.zig.
//!
//! The guard is how a person at the Mac stops an agent that is using it:
//! Esc twice within a second. It says so in a line, and says when the
//! owner's own keys or mouse are in use, so that nothing is typed on top
//! of them. It keeps no key: only whether one was Esc is looked at.
const std = @import("std");

pub const Event = enum {
    /// A key went down that is not Esc.
    key,
    /// Esc went down.
    escape,
    /// A mouse button went down, or the wheel turned.
    mouse,
    /// A password field took the keyboard: macOS passes no keys on.
    secure_on,
    secure_off,
    /// macOS turned the listening off and it did not come back.
    lost,
};

/// Two Escs this close together mean stop.
pub const esc_window_ms = 1000;
/// "touched" is said at most this often for each of keys and mouse.
pub const repeat_ms = 500;

pub const ready_line = "ready";

pub const Ears = struct {
    last_esc: ?i64 = null,
    said_key: ?i64 = null,
    said_mouse: ?i64 = null,
    deaf: bool = false,

    /// The line to print for `ev` heard at `now_ms`, or null when there
    /// is nothing new to say.
    pub fn hear(e: *Ears, ev: Event, now_ms: i64) ?[]const u8 {
        switch (ev) {
            .escape => {
                if (e.last_esc) |t| if (now_ms - t <= esc_window_ms) {
                    e.last_esc = null;
                    return "stop";
                };
                e.last_esc = now_ms;
                return said(&e.said_key, now_ms, "touched key");
            },
            .key => return said(&e.said_key, now_ms, "touched key"),
            .mouse => return said(&e.said_mouse, now_ms, "touched mouse"),
            .secure_on => {
                if (e.deaf) return null;
                e.deaf = true;
                // an Esc before the silence does not pair with one after it
                e.last_esc = null;
                return "deaf";
            },
            .secure_off => {
                if (!e.deaf) return null;
                e.deaf = false;
                return "hearing";
            },
            .lost => return "lost",
        }
    }

    fn said(last: *?i64, now_ms: i64, line: []const u8) ?[]const u8 {
        if (last.*) |t| if (now_ms - t < repeat_ms) return null;
        last.* = now_ms;
        return line;
    }
};

const testing = std.testing;

fn expectLine(want: ?[]const u8, got: ?[]const u8) !void {
    if (want == null or got == null) return testing.expect(want == null and got == null);
    try testing.expectEqualStrings(want.?, got.?);
}

test "esc_twice_within_a_second_is_stop" {
    var e = Ears{};
    try expectLine("touched key", e.hear(.escape, 10_000));
    try expectLine("stop", e.hear(.escape, 10_900));
    // the pair is used up: a third Esc is a key again, and starts over
    try expectLine("touched key", e.hear(.escape, 11_000));
    try expectLine("stop", e.hear(.escape, 11_400));
}

test "esc_twice_too_far_apart_is_two_keys" {
    var e = Ears{};
    try expectLine("touched key", e.hear(.escape, 0));
    try expectLine("touched key", e.hear(.escape, 1_001));
    try expectLine("stop", e.hear(.escape, 2_001));
}

test "a_key_between_the_two_does_not_save_the_agent" {
    var e = Ears{};
    _ = e.hear(.escape, 0);
    _ = e.hear(.key, 300);
    try expectLine("stop", e.hear(.escape, 600));
}

test "touched_is_said_once_in_a_while_for_keys_and_mouse_each" {
    var e = Ears{};
    try expectLine("touched key", e.hear(.key, 0));
    try expectLine(null, e.hear(.key, 100));
    try expectLine(null, e.hear(.key, 499));
    try expectLine("touched mouse", e.hear(.mouse, 200));
    try expectLine(null, e.hear(.mouse, 300));
    try expectLine("touched key", e.hear(.key, 500));
    try expectLine("touched mouse", e.hear(.mouse, 700));
}

test "a_password_field_is_said_once_each_way_and_splits_a_pair_of_escs" {
    var e = Ears{};
    try expectLine(null, e.hear(.secure_off, 0));
    _ = e.hear(.escape, 0);
    try expectLine("deaf", e.hear(.secure_on, 100));
    try expectLine(null, e.hear(.secure_on, 350));
    try expectLine("hearing", e.hear(.secure_off, 600));
    // 700 ms after the first Esc, but the silence lay between them: a key, not a stop
    try expectLine("touched key", e.hear(.escape, 700));
    try expectLine("stop", e.hear(.escape, 900));
}

test "lost_is_always_said" {
    var e = Ears{};
    try expectLine("lost", e.hear(.lost, 0));
    try expectLine("lost", e.hear(.lost, 1));
}
