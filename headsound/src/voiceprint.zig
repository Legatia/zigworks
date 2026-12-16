//! A voice as numbers, and how far two voices are apart. Works on 16 kHz
//! mono and on the voiced frames only (vowels and the like, where the shape
//! of the mouth and throat shows): 12 mel-frequency cepstral coefficients
//! per 32 ms frame every 10 ms, their mean and spread over the recording,
//! and the median pitch. Two prints are compared as two Gaussians (the
//! symmetric Kullback-Leibler divergence, averaged over the coefficients).
//!
//! This measures likeness. It is no proof of who speaks: a different
//! microphone or room moves a print, and a cloned or imitated voice can
//! land close to the real one.
const std = @import("std");
const fft = @import("fft.zig");
const pitch = @import("pitch.zig");

pub const rate: u32 = 16000;
pub const hop: usize = 160; // 10 ms, as the speech analysis
pub const frame: usize = 512; // 32 ms
pub const coeffs = 12;
/// Voiced frames a print needs: 3 seconds of them.
pub const min_frames = 300;

/// The band the coefficients are taken from.
pub const Band = enum {
    /// 100 to 7000 Hz.
    wide,
    /// 300 to 3400 Hz, what a telephone carries.
    phone,

    fn low(b: Band) f64 {
        return if (b == .wide) 100 else 300;
    }
    fn high(b: Band) f64 {
        return if (b == .wide) 7000 else 3400;
    }
    fn filters(b: Band) usize {
        return if (b == .wide) 24 else 15;
    }
};

const max_filters = 24;

pub const Print = struct {
    /// Voiced frames the print was made from.
    frames: usize,
    mean: [coeffs]f32,
    /// Standard deviation of each coefficient.
    dev: [coeffs]f32,
    /// Median pitch in Hz.
    pitch: f32,
    band: Band,
};

fn mel(hz: f64) f64 {
    return 2595.0 * std.math.log10(1.0 + hz / 700.0);
}

fn unmel(m: f64) f64 {
    return 700.0 * (std.math.pow(f64, 10.0, m / 2595.0) - 1.0);
}

/// Triangular filters evenly spaced in mel: filter j rises from edge[j] to
/// edge[j+1] and falls to edge[j+2] (in Hz).
const Bank = struct {
    n: usize,
    edge: [max_filters + 2]f64,

    fn init(band: Band) Bank {
        var b = Bank{ .n = band.filters(), .edge = undefined };
        const lo = mel(band.low());
        const step = (mel(band.high()) - lo) / @as(f64, @floatFromInt(b.n + 1));
        for (0..b.n + 2) |i| b.edge[i] = unmel(lo + step * @as(f64, @floatFromInt(i)));
        return b;
    }

    /// The log of the power each filter lets through.
    fn apply(b: Bank, power: []const f64, out: []f64) void {
        const bin_hz = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(frame));
        for (0..b.n) |j| {
            const l = b.edge[j];
            const c = b.edge[j + 1];
            const r = b.edge[j + 2];
            var sum: f64 = 0;
            var k: usize = @trunc(@ceil(l / bin_hz));
            while (k < power.len) : (k += 1) {
                const f = @as(f64, @floatFromInt(k)) * bin_hz;
                if (f >= r) break;
                const w = if (f <= c) (f - l) / (c - l) else (r - f) / (r - c);
                sum += w * power[k];
            }
            out[j] = @log(sum + 1e-12);
        }
    }
};

/// The cosine transform of the filters' logs. Coefficient 0 (the level) is
/// left out, so a louder or quieter recording gives the same numbers.
fn cepstrum(logs: []const f64, out: *[coeffs]f64) void {
    const m: f64 = @floatFromInt(logs.len);
    for (out, 1..) |*o, k| {
        var s: f64 = 0;
        for (logs, 0..) |e, j| s += e * @cos(std.math.pi * @as(f64, @floatFromInt(k)) * (@as(f64, @floatFromInt(j)) + 0.5) / m);
        o.* = s;
    }
}

/// The print of `x` (16 kHz mono). `hz` is the pitch of each 10 ms frame as
/// the speech analysis gives it (0: not voiced); only voiced frames count.
/// null when fewer than `min_frames` of them are there.
pub fn print(alloc: std.mem.Allocator, x: []const f32, hz: []const f32, band: Band) !?Print {
    var spec = try fft.Spectrum.init(alloc, frame);
    defer spec.deinit(alloc);
    const bank = Bank.init(band);
    var buf: [frame]f32 = undefined;
    var logs: [max_filters]f64 = undefined;
    var c: [coeffs]f64 = undefined;
    var sum: [coeffs]f64 = @splat(0);
    var sq: [coeffs]f64 = @splat(0);
    var n: usize = 0;
    for (hz, 0..) |h, i| {
        if (h <= 0) continue;
        const at = i * hop;
        if (at + frame > x.len) break;
        const s = x[at..][0..frame];
        // lift the high end, where a voice is weak (pre-emphasis)
        buf[0] = s[0];
        for (1..frame) |j| buf[j] = s[j] - 0.97 * s[j - 1];
        bank.apply(spec.compute(&buf), logs[0..bank.n]);
        cepstrum(logs[0..bank.n], &c);
        for (c, 0..) |v, k| {
            sum[k] += v;
            sq[k] += v * v;
        }
        n += 1;
    }
    if (n < min_frames) return null;
    const st = (try pitch.stats(alloc, hz)) orelse return null;
    var p = Print{ .frames = n, .mean = undefined, .dev = undefined, .pitch = st.median, .band = band };
    const nf: f64 = @floatFromInt(n);
    for (0..coeffs) |k| {
        const m = sum[k] / nf;
        p.mean[k] = @floatCast(m);
        p.dev[k] = @floatCast(@sqrt(@max(0, sq[k] / nf - m * m)));
    }
    return p;
}

/// How far two prints are apart: 0 for the same numbers, growing without
/// limit. The two must be of the same band.
pub fn distance(a: Print, b: Print) f32 {
    std.debug.assert(a.band == b.band);
    var d: f64 = 0;
    for (0..coeffs) |k| {
        // a coefficient that never moved would divide by nothing
        const va: f64 = @max(@as(f64, a.dev[k]) * a.dev[k], 1e-3);
        const vb: f64 = @max(@as(f64, b.dev[k]) * b.dev[k], 1e-3);
        const dm = @as(f64, a.mean[k]) - b.mean[k];
        d += 0.5 * (va / vb + vb / va) - 1 + 0.5 * dm * dm * (1 / va + 1 / vb);
    }
    return @floatCast(d / coeffs);
}

/// The two median pitches apart, in semitones (12 to the octave).
pub fn semitones(a: Print, b: Print) f32 {
    return @abs(12 * std.math.log2(a.pitch / b.pitch));
}

pub const Verdict = enum { alike, unsure, apart };

/// Under this distance two recordings are called alike. Set from few
/// voices (see the README); a guide and no more. The telephone's band
/// tells voices apart less well, so it is stricter.
pub fn alikeUnder(band: Band) f32 {
    return if (band == .wide) 0.12 else 0.1;
}

/// Over this distance two recordings are called apart.
pub fn apartOver(band: Band) f32 {
    return if (band == .wide) 0.25 else 0.2;
}

/// Median pitches further apart than this are called apart whatever the
/// rest says: more than one person's voice moves from day to day.
pub const pitch_apart: f32 = 7;

pub fn verdict(a: Print, b: Print) Verdict {
    const d = distance(a, b);
    if (semitones(a, b) > pitch_apart or d > apartOver(a.band)) return .apart;
    return if (d < alikeUnder(a.band)) .alike else .unsure;
}

// ---- tests ----

const testing = std.testing;

const Speaker = struct {
    f0: f64,
    /// Scales every formant: a longer or shorter throat.
    size: f64,
};

/// A made-up voice: harmonics of a wavering pitch, shaped by three formants
/// that move through the vowels in `order`, `hold` seconds each.
fn talk(alloc: std.mem.Allocator, who: Speaker, order: []const u8, hold: f64, secs: f64, gain: f64, seed: u64) ![]f32 {
    const vowels = [_][3]f64{
        .{ 730, 1090, 2440 }, // a
        .{ 270, 2290, 3010 }, // i
        .{ 300, 870, 2240 }, // u
        .{ 530, 1840, 2480 }, // e
        .{ 570, 840, 2410 }, // o
    };
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const n: usize = @trunc(secs * @as(f64, @floatFromInt(rate)));
    const out = try alloc.alloc(f32, n);
    var phase: f64 = 0;
    for (out, 0..) |*o, i| {
        const t = @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(rate));
        const pos = t / hold;
        const at: usize = @trunc(pos);
        // each vowel is held, then glides to the next in the last fifth
        const mix = @max(0, (pos - @floor(pos) - 0.8) / 0.2);
        const v0 = vowels[order[at % order.len]];
        const v1 = vowels[order[(at + 1) % order.len]];
        const f0 = who.f0 * (1 + 0.04 * @sin(2 * std.math.pi * 3.1 * t));
        phase += 2 * std.math.pi * f0 / @as(f64, @floatFromInt(rate));
        var acc: f64 = 0;
        var h: usize = 1;
        while (@as(f64, @floatFromInt(h)) * f0 < 7500) : (h += 1) {
            const f = @as(f64, @floatFromInt(h)) * f0;
            var amp: f64 = 0;
            for (0..3) |k| {
                const centre = who.size * (v0[k] * (1 - mix) + v1[k] * mix);
                const w = 90.0 + 40.0 * @as(f64, @floatFromInt(k));
                const x = (f - centre) / w;
                amp += 1 / (1 + x * x) / @as(f64, @floatFromInt(k + 1));
            }
            acc += amp * @sin(@as(f64, @floatFromInt(h)) * phase) / @as(f64, @floatFromInt(h));
        }
        o.* = @floatCast(gain * (0.25 * acc + (r.float(f64) - 0.5) * 0.002));
    }
    return out;
}

fn printOf(x: []const f32, band: Band) !?Print {
    const hz = try pitch.track(testing.allocator, x, rate, null);
    defer testing.allocator.free(hz);
    return print(testing.allocator, x, hz, band);
}

fn made(who: Speaker, order: []const u8, hold: f64, gain: f64, seed: u64, band: Band) !Print {
    const x = try talk(testing.allocator, who, order, hold, 6, gain, seed);
    defer testing.allocator.free(x);
    return (try printOf(x, band)).?;
}

const anna = Speaker{ .f0 = 205, .size = 1.12 };
const jan = Speaker{ .f0 = 118, .size = 0.94 };

test "the_same_voice_saying_other_things_is_nearer_than_another_voice" {
    inline for (.{ Band.wide, Band.phone }) |band| {
        const a1 = try made(anna, &.{ 0, 1, 2, 3, 4 }, 0.21, 1, 1, band);
        const a2 = try made(anna, &.{ 3, 0, 4, 1, 2 }, 0.17, 1, 2, band);
        const j1 = try made(jan, &.{ 0, 1, 2, 3, 4 }, 0.21, 1, 3, band);
        const j2 = try made(jan, &.{ 4, 2, 0, 3, 1 }, 0.19, 1, 4, band);
        try testing.expect(distance(a1, a2) * 3 < distance(a1, j1));
        try testing.expect(distance(j1, j2) * 3 < distance(a2, j2));
        try testing.expectEqual(Verdict.alike, verdict(a1, a2));
        try testing.expectEqual(Verdict.alike, verdict(j1, j2));
        try testing.expectEqual(Verdict.apart, verdict(a1, j1));
        try testing.expectApproxEqAbs(@as(f32, 205), a1.pitch, 6);
        try testing.expectApproxEqAbs(@as(f32, 118), j1.pitch, 4);
    }
}

test "the_same_throat_at_another_pitch_is_apart_by_its_pitch" {
    const low = try made(.{ .f0 = 110, .size = 1 }, &.{ 0, 1, 2, 3, 4 }, 0.2, 1, 5, .wide);
    const high = try made(.{ .f0 = 220, .size = 1 }, &.{ 0, 1, 2, 3, 4 }, 0.2, 1, 6, .wide);
    try testing.expectApproxEqAbs(@as(f32, 12), semitones(low, high), 0.5);
    try testing.expectEqual(Verdict.apart, verdict(low, high));
}

/// A print with every coefficient's mean at `mean` and spread 1: two of
/// them are apart by the square of the difference of their means.
fn flat(mean: f32, pitch_hz: f32, band: Band) Print {
    return .{ .frames = min_frames, .mean = @splat(mean), .dev = @splat(1), .pitch = pitch_hz, .band = band };
}

test "between_the_two_thresholds_the_verdict_is_unsure" {
    const a = flat(0, 150, .wide);
    // 0.4 apart in every mean: a distance of 0.16, between 0.12 and 0.25
    const near = flat(0.4, 150, .wide);
    try testing.expectApproxEqAbs(@as(f32, 0.16), distance(a, near), 1e-4);
    try testing.expectEqual(@as(f32, 0), semitones(a, near));
    try testing.expectEqual(Verdict.unsure, verdict(a, near));
    try testing.expectEqual(Verdict.unsure, verdict(near, a));
    // just inside each threshold
    try testing.expectEqual(Verdict.alike, verdict(a, flat(0.33, 150, .wide)));
    try testing.expectEqual(Verdict.unsure, verdict(a, flat(0.36, 150, .wide)));
    try testing.expectEqual(Verdict.unsure, verdict(a, flat(0.49, 150, .wide)));
    try testing.expectEqual(Verdict.apart, verdict(a, flat(0.51, 150, .wide)));
    // the telephone's band is stricter: 0.10 and 0.20
    const p = flat(0, 150, .phone);
    try testing.expectEqual(Verdict.alike, verdict(p, flat(0.3, 150, .phone)));
    try testing.expectEqual(Verdict.unsure, verdict(p, flat(0.33, 150, .phone)));
    try testing.expectEqual(Verdict.unsure, verdict(p, flat(0.44, 150, .phone)));
    try testing.expectEqual(Verdict.apart, verdict(p, flat(0.46, 150, .phone)));
    // unsure by distance still turns apart when the pitches are far apart
    try testing.expectEqual(Verdict.apart, verdict(a, flat(0.4, 150 * 1.6, .wide)));
    // and 7 semitones or fewer leave the distance to decide
    try testing.expectEqual(Verdict.unsure, verdict(a, flat(0.4, 150 * 1.45, .wide)));
}

test "another_throat_at_the_same_pitch_is_apart_by_distance" {
    // the pitch rule has no part: both speak at 150 Hz
    const small = try made(.{ .f0 = 150, .size = 1.15 }, &.{ 0, 1, 2, 3, 4 }, 0.2, 1, 10, .wide);
    const large = try made(.{ .f0 = 150, .size = 0.88 }, &.{ 0, 1, 2, 3, 4 }, 0.2, 1, 11, .wide);
    try testing.expect(semitones(small, large) < 1);
    try testing.expect(distance(small, large) > apartOver(.wide));
    try testing.expectEqual(Verdict.apart, verdict(small, large));
    // a spread that differs is distance too, with equal means
    var wide_spread = flat(0, 150, .wide);
    wide_spread.dev = @splat(2.2);
    try testing.expect(distance(flat(0, 150, .wide), wide_spread) > apartOver(.wide));
    try testing.expectEqual(Verdict.apart, verdict(flat(0, 150, .wide), wide_spread));
}

test "a_quieter_recording_gives_the_same_print" {
    const loud = try made(anna, &.{ 0, 1, 2, 3, 4 }, 0.2, 1, 7, .wide);
    const quiet = try made(anna, &.{ 0, 1, 2, 3, 4 }, 0.2, 0.2, 7, .wide);
    try testing.expect(distance(loud, quiet) < 0.02);
    try testing.expectEqual(@as(f32, 0), distance(loud, loud));
}

test "too_little_voice_gives_no_print" {
    const short = try talk(testing.allocator, anna, &.{ 0, 1 }, 0.2, 2, 1, 8);
    defer testing.allocator.free(short);
    try testing.expect((try printOf(short, .wide)) == null);
    // noise has no pitch, so no frame of it counts
    var prng = std.Random.DefaultPrng.init(9);
    const r = prng.random();
    const noise = try testing.allocator.alloc(f32, rate * 5);
    defer testing.allocator.free(noise);
    for (noise) |*v| v.* = (r.float(f32) - 0.5) * 0.3;
    try testing.expect((try printOf(noise, .wide)) == null);
}

test "the_filters_cover_their_band_and_each_has_bins" {
    inline for (.{ Band.wide, Band.phone }) |band| {
        const b = Bank.init(band);
        try testing.expectApproxEqAbs(band.low(), b.edge[0], 1e-6);
        try testing.expectApproxEqAbs(band.high(), b.edge[b.n + 1], 1e-6);
        const bin_hz = @as(f64, @floatFromInt(rate)) / @as(f64, @floatFromInt(frame));
        for (0..b.n) |j| try testing.expect(b.edge[j + 2] - b.edge[j] > 2 * bin_hz);
    }
}
